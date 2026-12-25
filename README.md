<p align="center"><img src="docs/icon.png" width="128" alt="The Fotos icon: a green flower"></p>

<h1 align="center">Fotos</h1>

**The look and feel of Apple's Photos app, with [Drime](https://drime.cloud) as the cloud instead of iCloud. And one thing more: AI assistants can work with your photos through MCP.**

Fotos is a free, open-source app for iPhone and iPad. It shows your whole photo library in one timeline, backs up the originals to your own Drime storage, and can free up space on the iPhone. On the Home Screen it is called **Photos**.

[Website](https://saurabhhbansal.github.io/homeroll-drime/) · [Set-up guide](https://saurabhhbansal.github.io/homeroll-drime/setup/) · [Privacy](https://saurabhhbansal.github.io/homeroll-drime/privacy/) · [Download](../../releases)

<p align="center">
  <img src="docs/screenshots/1-library.png" width="160" alt="Library">
  <img src="docs/screenshots/4-years.png" width="160" alt="Years">
  <img src="docs/screenshots/2-viewer.png" width="160" alt="Viewer">
  <img src="docs/screenshots/3-editor.png" width="160" alt="Editor">
</p>

## What it does

| | |
| --- | --- |
| **Library** | Photos on the iPhone and photos that are only in Drime, together in one timeline, each shown once. Years, Months and All, pinch to zoom, memories, albums, people. |
| **Backup** | Full-size originals, Live Photos with their motion, and edits next to the original. What Drime already has is recognised and not uploaded again. |
| **Free Up Space** | Like *Optimize iPhone Storage*: Drime first proves that it holds exactly the same file, then iOS asks you, and a small copy stays that opens offline. |
| **Editing** | Light, filters, crop and markup. Non-destructive: *Revert to Original* works, in Apple's Photos too. |
| **AI editing** | *Clean Up* in the editor suggests what is in the way and removes what you mark, on the iPhone itself. With your own key from Google or OpenAI it also changes what you describe, extends and reframes photos. |
| **Search and people** | Things, scenes, text in pictures and faces are recognised on the iPhone itself. |
| **Hidden and shared albums** | Hidden photos stay behind Face ID and leave Apple's Photos. Albums can be shared with other Drime users. |
| **AI assistants (MCP)** | See below. |

More about each: [How Fotos works](docs/how-it-works.md).

> **If you use iCloud Photos** with *Optimize iPhone Storage*, switch to *Download and Keep Originals* (Settings → Photos) before you use Free Up Space. Otherwise iOS may also offload the small copies, and freed photos then need a connection to show.

## AI assistants (MCP)

Fotos has its own [MCP](https://modelcontextprotocol.io) server, so an assistant such as Claude can work with your library: *"Find the pictures from 14 August and use the best three on this website."* It can search, look at pictures, make and fill albums, write captions, find duplicates and, if you allow it, use the real photos and videos in a project.

| | On this iPhone | Your own Cloudflare |
| --- | --- | --- |
| Works | while the app is open, in the same Wi-Fi | also while the iPhone is off |
| You need | a computer with, for example, Claude Code | a free Cloudflare account |

- **Off until you switch it on.** Changes, people, locations and original files each have their own switch.
- **It cannot delete anything.** It can only propose; you decide in the app.
- **It never sees** hidden, recently deleted or shared-album photos.
- **Nothing runs through the developer.** There is no server in between.

Full description: [AI assistants](docs/mcp.md).

## Install

1. Download the `.ipa` file from the latest [release](../../releases).
2. Install it with [SideStore](https://sidestore.io) or [AltStore](https://altstore.io). Requires iOS 26.
3. Open **Photos**, allow access to your photos and connect your Drime account. The [set-up guide](https://saurabhhbansal.github.io/homeroll-drime/setup/) shows each step.

> The AI assistants and *Sign in with Drime* come with version 2.1, which is in beta now ([releases](../../releases)). Version 2.0 connects with a Drime access token: Drime → **Settings → Developers → Create token** ([direct link](https://app.drime.cloud/account-settings#developers)), with read and write access to files and folders. It is kept in the iPhone's Keychain.

## Build

```sh
brew install xcodegen
./build-ipa.sh            # the unsigned .ipa is then in build-ipa/
```

Or run `xcodegen generate`, open the project in Xcode and use the `HomeRoll` scheme. The on-device models are not in the repository; the scripts `scripts/*-model.sh` fetch and convert them. Without them the app builds, but People and sentence search stay off. Every push builds an unsigned `.ipa` in GitHub Actions; pushing a `v*` tag attaches it to a release.

```
App/                Interface; App/API/ImmichClient.swift is the way to the data
App/Drime/          Drime API, backup records, library catalog, media, PhotoKit actions and edits
App/Intelligence/   On-device analysis: labels, text, faces, people, sentence search
Share/              "Save to Drime" share extension
Widget/             Memories and featured photo widgets
worker/             The MCP server for your own Cloudflare account
site/               The website, as published; site-src/ is its moving part
```

Automated and device checks: [simulator walkthrough](docs/simulator-checks.md). State and architecture: [HANDOVER.md](HANDOVER.md).

## Credits and license

Fotos began as a fork of [HomeRoll](https://github.com/silentprovider423/HomeRoll), a client for Immich in the style of Apple's Photos, and builds on its grid, transitions, viewer, editor and memories. Some internal names still say HomeRoll, so that existing installations keep their data.

[GPL-3.0](LICENSE), like HomeRoll. Models: [GhostFaceNetV1](https://github.com/HamadYA/GhostFaceNets) (© 2022 HamadYA, MIT), SFace (OpenCV Zoo, Apache-2.0), MobileCLIP (Apple, Apple Sample Code License), Depth Anything V2 Small (Apache-2.0, Core ML version by Apple), [LaMa](https://github.com/advimman/lama) (Samsung, Apache-2.0), CLIP tokenizer merges (OpenAI, MIT). Not affiliated with Apple, Immich or Drime.
