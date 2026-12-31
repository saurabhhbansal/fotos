# Encryption

Apple asks about encryption for every upload. `ITSAppUsesNonExemptEncryption` in `project.yml` answers it for the app, the share extension and the widget: `false`, which means
no encryption, or only encryption that is exempt. **It is a legal statement of the owner, who confirmed it on 31 December 2026.** If it ever has to be answered differently, take the key out of all three places, and App Store
Connect asks again.

What is in the app (looked through on 31 December 2026):

| What | Whose encryption |
|---|---|
| All connections to Drime, Cloudflare, AI services: HTTPS through `URLSession` | iOS |
| Sign-ins and keys in the Keychain | iOS |
| Checksums of files, the check of a sign-in (PKCE): SHA-256 through CryptoKit | hashes and authentication, no encryption of data |
| File protection of the app's own databases | iOS |
| `agent-server.js`, the optional server for AI assistants: AES-GCM | Cloudflare's Web Crypto. The file lies in the app as text and runs only in the person's own Cloudflare account, never on the device |

The app brings no encryption of its own and changes none. Apple calls encryption built into the operating system typically exempt from uploading documents
([Complying with Encryption Export Regulations](https://developer.apple.com/documentation/security/complying-with-encryption-export-regulations)).

**Open:** the same page says that somebody may instead have to send a yearly self-classification report to the US government (due on 1 February for the year before). Whether that
applies to this app could not be settled from Apple's text. Ask Apple's developer support or a lawyer if in doubt.

Look through this table again when a library or an encryption is added.
