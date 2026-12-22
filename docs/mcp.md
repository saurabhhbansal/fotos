# AI assistants

HomeRoll can let an AI assistant that speaks MCP (Claude and others) work with your library: search it, look at pictures, make and
fill albums, write captions, name people, find duplicates, and – if you allow it – use the photos and videos themselves in a project.

Everything is **off** until you switch it on: Collections → your picture → **AI Assistants**.

| | On this iPhone | Your own Cloudflare |
|---|---|---|
| Works | while the app is open and on screen, in the same Wi-Fi | also while the iPhone is off |
| You need | a computer with, for example, Claude Code | a free Cloudflare account and a Drime token made for it |
| Your changes | are made at once | wait in your Drime until the app opens |

Your own Cloudflare: open **AI Assistants → Your Own Cloudflare** and follow the three steps there. What the server is and what Cloudflare asks for is
in [worker/README.md](../worker/README.md).

## What an assistant can and cannot do

- It never sees hidden, recently deleted or shared-album photos.
- **Allow Changes**, **Share People**, **Share Locations** and **Original Photos & Videos** are separate switches, all off at first.
- It cannot delete anything. Deleting and Free Up Space are only proposals; they wait under "Waiting for You" until you confirm them.
- Everything it changed is listed under **Activity**, with Undo where that is possible.

## Photos in a project

With "Original Photos & Videos" on, you can ask for example: *"Use my pictures from 14 August in this website."* The assistant searches, gets
download links and saves the files. A link works for 15 minutes, for anyone who has it.

- On this iPhone: if "Share Locations" is off, the place is removed from the files. HEIC can be converted to JPEG.
- Your own Cloudflare: files come as they are stored, **with** the place they were taken; only backed-up items.

## Privacy

- The assistant passes what it reads on to the company that runs it.
- On this iPhone: nothing else leaves your Wi-Fi. The connection is not encrypted, so use it only in a Wi-Fi you trust.
- Your own Cloudflare: the app keeps a list of your photos, and small pictures if you choose, as ordinary files in your Drime. Your server reads them with a Drime
  token that can technically reach all files in your Drime; it is stored there encrypted with your access key. After "Disconnect", delete the token in Drime.
- An address with a key in it is like a password. "New Key" ends the old one at once.

Details for developers: [mcp-format.md](mcp-format.md).
