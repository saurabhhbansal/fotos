# AI assistants

Fotos can let an AI assistant that speaks MCP (Claude and others) work with your library: search it, look at pictures, make and
fill albums, write captions, group, merge and name people, find duplicates, and – if you allow it – use the photos and videos themselves in a project.

Everything is **off** until you switch it on: Collections → your picture → **AI**.

| | On this iPhone | Your own Cloudflare |
|---|---|---|
| Works | while the app is open and on screen, in the same Wi-Fi | also while the iPhone is off |
| You need | a computer with, for example, Claude Code | a free Cloudflare account |
| Your changes | are made at once | wait in your Drime until the app opens |

Your own Cloudflare: open **AI → Your Own Cloudflare**.

1. **Set Up with Cloudflare**: sign in and allow it. (If Cloudflare shows an error, take the second way.) Or **Use a Cloudflare Token**: Cloudflare opens with the form filled in; create the token, copy it, paste it into the app.
   The app makes the server in your account and waits until its address answers, which can take a few minutes. You can leave the page; if the app is closed, it goes on later.
2. **Allow Access to Drime**: Drime asks once more, this time for your server. Use the same Drime account as in the app. Or make a Drime token for the server (Drime → Settings → Developers: *Restricted*, *Files: Write*, everything else *No Access*) and paste it.

The app then shows the address and the key for your assistant. It keeps no access to Cloudflare. A new version of the server comes with the app: **Update Server** appears on
the same page, and **Remove Server** deletes it from your account. **Set Up by Hand** is the way through your own GitHub account; what the server is and what Cloudflare asks for then is
in [worker/README.md](../worker/README.md).

## More than one phone

Your phones, iPhone or Android, can use one server, so your assistant keeps one address and key. Set it up on one phone. There, open **Your Own
Cloudflare → Add Another Phone** and send the code to the other one, which enters it under **Use the Server of Another Phone**. Both phones use the same
Drime account. The code holds the server's keys, so treat it like a password.

The assistant sees one phone's library at a time, and its changes are applied on that phone. **Use This iPhone's Library** switches. Do not set the
server up a second time on the other phone: that disconnects the first one.

## What an assistant can and cannot do

- It never sees hidden, recently deleted or shared-album photos.
- **Allow Changes**, **Share People**, **Share Locations** and **Original Photos & Videos** are separate switches, all off at first.
- It cannot delete anything. Deleting and Free Up Space are only proposals; they wait under "Waiting for You" until you confirm them.
- With Allow Changes and Share People it can sort people: put the photos of one person together, merge two groups that are the same person, take out a photo that shows somebody else, hide strangers.
- Everything it changed is listed under **Activity** with an **Undo** button, albums it made included. What you changed yourself since stays as you left it.

## Photos in a project

With "Original Photos & Videos" on, you can ask for example: *"Use my pictures from 14 August in this website."* The assistant searches, gets
download links and saves the files. A link works for 15 minutes, for anyone who has it.

- On this iPhone: if "Share Locations" is off, the place is removed from the files. HEIC can be converted to JPEG.
- Your own Cloudflare: files come as they are stored, **with** the place they were taken; only backed-up items.

## Privacy

- The assistant passes what it reads on to the company that runs it.
- On this iPhone: nothing else leaves your Wi-Fi. The connection is not encrypted, so use it only in a Wi-Fi you trust.
- Your own Cloudflare: the app keeps a list of your photos, and small pictures if you choose, as ordinary files in your Drime. Your server reads them with
  its own access to your Drime. That can technically reach all files in your Drime; it is stored there encrypted with your access key and never comes to the iPhone if you allowed it with a tap.
  "Disconnect" and "Remove Server" end such an access; you can also end it in Drime under Settings → Devices & apps. A token you made has to be deleted in Drime.
- The access you allowed ends by itself if neither an assistant nor the app uses it for 90 days. The app then shows a button to allow it again; address and key stay the same.
- To make, update or remove the server, the app uses an access to your Cloudflare account that can edit Workers. It keeps it in memory only and ends it afterwards; a pasted token you can delete yourself.
- An address with a key in it is like a password. "New Key" ends the old one at once.

Details for developers: [mcp-format.md](mcp-format.md).
