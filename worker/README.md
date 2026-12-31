# Fotos agents

A small server for [Fotos](https://github.com/saurabhhbansal/fotos). It lets an AI assistant, such as Claude, work with
your photo library, also while the iPhone is off. It runs in **your own** Cloudflare account; nobody else runs anything for you.

The easy way is in the app: **AI Assistants → Your Own Cloudflare**. It makes the server in your account for you, from `Resources/agent-server.js`, which is
this folder as one file. The way below gives you a copy of the source code that you can change.

[![Deploy to Cloudflare](https://deploy.workers.cloudflare.com/button)](https://deploy.workers.cloudflare.com/?url=https://github.com/saurabhhbansal/fotos/tree/main/worker)

## Set up by hand

1. Press the button. Cloudflare asks you to sign in and to connect a GitHub or GitLab account, because it puts a copy of this folder there.
2. **SETUP_SECRET:** replace what is there with a long random password of your own, at least 16 characters. Keep it for step 4.
3. *Create and deploy*. When it is done, Cloudflare shows the address of your server: `https://….workers.dev`.
4. In the app: **AI Assistants → Your Own Cloudflare → Set Up by Hand**. Enter the address and the setup secret and tap
   **Connect and Allow Access to Drime**. If your version of the app has no such button, enter a Drime token made only for this as well
   (Drime → Settings → Developers: *Restricted*, *Files: Write*, everything else *No Access*).
5. Give your assistant the address and the key that the app shows.

Without the button: `npm ci`, `npx wrangler deploy`, `npx wrangler secret put SETUP_SECRET`.

## What it does

- It reads the list of photos that the app leaves in your Drime, and answers questions about it.
- Changes are written into a folder in your Drime. The app makes them the next time it is open. Deleting is only ever proposed; you decide in the app.
- The files themselves can only be fetched if you allow it in the app, through links that end after 15 minutes. A link works for anyone who has it.
- Its access to Drime (its own sign-in, or a token you made) is stored encrypted, with the access key that only your assistant and your app have. The list of photos
  is held in memory only. Requests are not logged. The access can technically reach all files in your Drime.
- If you disconnect in the app, the access, the keys and the links are deleted, and the server ends its sign-in at Drime. Cloudflare can restore a Durable Object's data for up to 30 days;
  what could be restored is encrypted. A token you made stays valid until you delete it in Drime.

## Limits of Cloudflare's free plan

100,000 requests a day are far more than an assistant makes. One call may fetch about 20 files from Drime, so searching a very large library
right after a pause can take several calls; the answer then says so, and the assistant goes on by itself.

## Update or remove

A server made by the app is updated and removed there (*Update Server*, *Remove Server*). For one set up by hand: your copy does not update itself. For a new version, delete the Worker in Cloudflare and the copy in GitHub, press the button again, and connect again in
the app. Nothing is lost: only the connection lives here. To stop using it, disconnect in the app first, then delete the Worker.

## Development

```
npm ci
npm test              # runs in workerd, Cloudflare's runtime, against a Drime that lives in memory; no account needed
npm run types
npm run check-tools   # src/agent-tools.json is a copy of Resources/agent-tools.json
npm run app-bundle    # after every change here: writes Resources/agent-server.js, the file the app uploads
npm run measure -- <folder>
```

The contract with the app is [docs/mcp-format.md](https://github.com/saurabhhbansal/fotos/blob/main/docs/mcp-format.md).
`test/fixture` is written by the app's own exporter: `check-mcp export worker/test/fixture` (see `scripts/check-mcp.swift`).

Licence: all rights reserved, like the app; you may run it in your own Cloudflare account for your own use, see [LICENSE](../LICENSE).
